!macro customInstallMode
  StrCpy $isForceCurrentInstall "1"
!macroend

; Stop the background daemons BEFORE any files are written.
;
; Both daemons live in $INSTDIR\resources\bin and run under their own Scheduled
; Tasks, with lifetimes independent of the app. Windows locks a running
; executable's image, so if they are alive when the installer extracts, their
; .exe files are silently left at the OLD version - electron-builder's NSIS only
; knows how to stop the *app*. That is how an install ends up with a new UI
; talking to a months-old daemon, which then rejects newer IPC ops with
; "bad request: unknown variant ..." (see ipc.rs) while the app reports the
; daemon as unresponsive.
;
; customInit runs at the end of the installer's .onInit - before the install
; section extracts files and before the old version's uninstaller is invoked -
; and it runs on SILENT auto-update installs too, which is the path that hits
; this on every single update. (customInstall would be too late: it fires after
; extraction.)
;
; Asymmetric on purpose:
;   - detectord: fully remove the task. `service uninstall` (no --purge) keeps
;     enrollment/state/logs and knows its own SID-suffixed + legacy task names.
;     Safe because ensureDetectord() re-runs `service install` unconditionally on
;     every app start, so the task comes back on next launch.
;   - stdiod: kill the process only, do NOT remove its task. Its self-heal
;     (maybeRefreshStdiodInstall) only re-installs when the task is ALREADY
;     registered, so removing it here would strand the daemon until the user
;     re-enabled it by hand. Only the copy in $INSTDIR: the SealGate for
;     Beeper setup installs its own sealgate-stdiod.exe elsewhere, and that
;     one may be the daemon serving every profile.
;
; Best-effort throughout: every call is ignored on failure, so a fresh install
; (nothing running, no $INSTDIR yet) just no-ops through it.
!macro customInit
  ; We are inside .onInit, so leave the registers as we found them.
  Push $0

  ; Remove detectord's scheduled task + stop it. Empty/absent $INSTDIR on a
  ; first install simply makes this fail harmlessly; the taskkill below is the
  ; backstop that actually guarantees the lock is released.
  nsExec::Exec '"$INSTDIR\resources\bin\sealgate-detectord.exe" service uninstall'
  Pop $0

  ; Backstop for both: releases the file lock even if the task removal above
  ; failed, the task name was unexpected, or the process outlived its task.
  nsExec::Exec 'taskkill /f /im sealgate-detectord.exe'
  Pop $0
  nsExec::Exec `powershell -NoProfile -NonInteractive -Command "Get-Process sealgate-stdiod -ErrorAction SilentlyContinue | Where-Object { $$_.Path -eq '$INSTDIR\resources\bin\sealgate-stdiod.exe' } | Stop-Process -Force"`
  Pop $0

  Pop $0

  ; Give Windows a moment to drop the image handles before extraction starts.
  ; NOTE: stdiod's task keeps <RestartOnFailure> (PT1M), so a very slow
  ; extraction could see it respawn and re-lock its own binary. That is the
  ; pre-existing behaviour, not a regression - detectord, the one that actually
  ; broke, is fully stopped above.
  Sleep 1500
!macroend

; electron-builder's check for a running app, in the installer and the
; uninstaller: it kills every process that runs from $INSTDIR and waits until
; none is left. stdiod and detectord run from $INSTDIR under scheduled tasks
; that restart them after a failure, and a kill counts as one: the daemon
; comes back, and a silent uninstall waits forever. So first end those tasks
; (a clean end is not a failure), then run the usual check. The stdiod
; uninstall step later moves the service to another SealGate install, or
; removes the task; an update's new app starts it again.
; electron-builder includes these only without a customCheckAppRunning, and
; its _CHECK_APP_RUNNING below needs them.
!ifndef GetProcessInfo
  !include "getProcessInfo.nsh"
  Var pid
!endif

!macro customCheckAppRunning
  nsExec::Exec `"$PowerShellPath" -NoProfile -NonInteractive -Command "Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { @($$_.Actions | Where-Object { $$_.Execute -and $$_.Execute.Trim([char]34).StartsWith('$INSTDIR\', 'CurrentCultureIgnoreCase') }).Count -gt 0 } | Stop-ScheduledTask -ErrorAction SilentlyContinue"`
  Pop $0
  Sleep 1000
  !insertmacro IS_POWERSHELL_AVAILABLE
  !insertmacro _CHECK_APP_RUNNING
!macroend

; After the files are in place: start the stdiod task again if it runs this
; app's exe. customCheckAppRunning ended it cleanly, and a clean end does not
; restart (only a failure does), so without this the tunnel stays down until
; the next logon or app start. The task is not started if it is disabled or
; gone (the tunnel is off).
!macro customInstall
  nsExec::Exec `powershell -NoProfile -NonInteractive -Command "Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $$_.State -eq 'Ready' -and @($$_.Actions | Where-Object { $$_.Execute -and $$_.Execute.Trim([char]34) -ieq '$INSTDIR\resources\bin\sealgate-stdiod.exe' }).Count -gt 0 } | Start-ScheduledTask -ErrorAction SilentlyContinue"`
  Pop $0
!macroend

; SealGate uninstall hook. Each question defaults to Yes (remove the data).
; A silent uninstall keeps the data, or removes it all with --delete-app-data
; (electron-builder's own switch, which also deletes the app's userData). An
; update runs the old version's
; uninstaller with --updated: then it does nothing, so the update keeps
; everything. A real uninstall, silent too (winget, MDM), always removes the
; app's part of stdiod, since its exe goes with the app. Runs before the app
; files are removed, so the daemon binary is still present.
!macro customUnInstall
  ${if} ${isUpdated}
    Goto sg_skip
  ${endIf}

  ; Silent: no questions. Remove the data only with --delete-app-data.
  Var /GLOBAL sgRemoveData
  StrCpy $sgRemoveData "0"
  ClearErrors
  ${GetParameters} $R0
  ${GetOptions} $R0 "--delete-app-data" $R1
  ${ifNot} ${Errors}
    StrCpy $sgRemoveData "1"
  ${endIf}

  ; Transient startup log - always removed on a real uninstall.
  Delete "$TEMP\sg-startup.log"

  ; The app's part of stdiod, always: this exe goes with the app, so the
  ; scheduled task must not keep pointing at it. `uninstall --installer
  ; desktop` turns off the app's profile (or deletes it with --purge) and
  ; stops the task, unless another SealGate install (the SealGate for Beeper
  ; setup, an install script) remains: then the task moves to that install's
  ; exe and keeps serving its profiles. Other profiles are never touched.
  ${if} ${Silent}
    StrCmp $sgRemoveData "1" sg_removeDaemonData sg_keepDaemonData
  ${endIf}
  MessageBox MB_YESNO|MB_ICONQUESTION "Also delete this app's saved sign-in for the SealGate tunnel (stdiod)? Sign-ins of other SealGate installs stay." IDNO sg_keepDaemonData
  sg_removeDaemonData:
    nsExec::ExecToLog '"$INSTDIR\resources\bin\sealgate-stdiod.exe" uninstall --installer desktop --removes-exe --purge'
    Goto sg_daemonDone
  sg_keepDaemonData:
    nsExec::ExecToLog '"$INSTDIR\resources\bin\sealgate-stdiod.exe" uninstall --installer desktop --removes-exe'
  sg_daemonDone:

  ; Stop + remove the detector daemon (scheduled task + its enrollment,
  ; seen-store, quarantine records, logs). `service uninstall --purge` handles
  ; the SID-named task (and the legacy name) and wipes its data dir.
  ${if} ${Silent}
    StrCmp $sgRemoveData "1" sg_removeDetectord sg_skipDetectord
  ${endIf}
  MessageBox MB_YESNO|MB_ICONQUESTION "Stop and remove the SealGate detector daemon (background MCP monitor + its quarantine records)?" IDNO sg_skipDetectord
  sg_removeDetectord:
    nsExec::ExecToLog '"$INSTDIR\resources\bin\sealgate-detectord.exe" service uninstall --purge'
    RMDir /r "$APPDATA\sealgate-detectord"
  sg_skipDetectord:

  ; Remove all app data (userData under both name variants + the per-user dir).
  ${if} ${Silent}
    StrCmp $sgRemoveData "1" sg_removeData sg_skipData
  ${endIf}
  MessageBox MB_YESNO|MB_ICONQUESTION "Remove all SealGate data (settings and logs)?" IDNO sg_skipData
  sg_removeData:
    RMDir /r "$APPDATA\sealgate-client-2"
    RMDir /r "$LOCALAPPDATA\sealgate-client-2"
    RMDir /r "$APPDATA\SealGate"
    RMDir /r "$LOCALAPPDATA\SealGate"
    RMDir /r "$PROFILE\.sealgate"
  sg_skipData:

  sg_skip:
!macroend
