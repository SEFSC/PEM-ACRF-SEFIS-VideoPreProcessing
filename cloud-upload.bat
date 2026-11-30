@echo off
setlocal enableextensions disabledelayedexpansion
title SEFIS Video Bulk Cloud Upload

echo ==========================================================================
echo                        SEFIS Video Bulk Cloud Upload
echo ==========================================================================
echo.

:: ============================================================================
:: USER CONFIGURABLE BANDWIDTH & PERFORMANCE SETTINGS (Adjust speeds here)
:: ============================================================================
:: Speed used during nights (17:00-07:00) and weekends (Sat-Sun)
:: Note: Rclone uses Bytes/sec (e.g., 5M = 5 MiB/s = ~42 Mbps; off = unlimited)
set "OFF_HRS_BW=off"

:: Speed used during business hours (07:00-17:00, Mon-Fri)
set "WORKDAY_BW=5M"

:: Parallel file transfers & hash checkers (Balanced for 1 Gbps SSD Network Drives)
:: RAM usage = TRANSFERS x GCS_CHUNK_SIZE (4 x 64M = ~256 MB RAM)
set "TRANSFERS=4"
set "CHECKERS=8"
set "GCS_CHUNK_SIZE=64M"

:: ============================================================================
:: PROMPT FOR CONFIGURATION FILE
:: ============================================================================
set "CONFIG_FILE=%~1"

:: Always prompt the user via Windows File Explorer if no file was passed directly
if not defined CONFIG_FILE (
    echo [-^>] Opening Windows File Explorer...
    echo [-^>] Please select the target YAML configuration file for this run.
    echo.
    
    for /f "delims=" %%I in ('powershell -NoProfile -Sta -ExecutionPolicy Bypass -Command "Add-Type -AssemblyName System.Windows.Forms; $dialog = New-Object System.Windows.Forms.OpenFileDialog; $dialog.Filter = 'YAML Files (*.yaml;*.yml)|*.yaml;*.yml|All Files (*.*)|*.*'; $dialog.Title = 'Select Target Project YAML Configuration File'; if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $dialog.FileName }"') do (
        set "CONFIG_FILE=%%I"
    )
)

:: Abort safely if the user closes or cancels the File Explorer window
if not defined CONFIG_FILE (
    echo [!] CANCELED: No configuration file was selected. Process aborted.
    pause
    exit /b 1
)

:: Clean surrounding quotes from file path string
set "CONFIG_FILE=%CONFIG_FILE:"=%"

if not exist "%CONFIG_FILE%" (
    echo [!] FATAL ERROR: Specified configuration file does not exist:
    echo     "%CONFIG_FILE%"
    pause
    exit /b 1
)

echo [+] Selected Config File: %CONFIG_FILE%
echo [-^>] Extracting target parameters from YAML file...

:: ============================================================================
:: COMMENT-SAFE YAML PARSING & PATH NORMALIZATION
:: ============================================================================
set "GCP_BUCKET_PATH="
set "LOCAL_SOURCE="
set "VIDEO_EXT="
set "LOG_DIR="

:: Reads YAML via $env:CONFIG_FILE using [char]34 (") and [char]39 (') to avoid cmd.exe quote bugs.
:: Safely ignores '#' comment lines, strips inline '# comments', and normalizes UNC/drive paths.
for /f "usebackq tokens=1,* delims==" %%A in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$q=[string][char]34; $s=[string][char]39; $c1=[string][char]1; $lines=@(Get-Content -LiteralPath $env:CONFIG_FILE); function y($k){ $out=''; foreach($l in $lines){ if($l -match ('^\s*'+$k+'\s*:\s*(.*)$')){ $v=$matches[1].Trim(); if($v.StartsWith('#')){$v=''} elseif($v.StartsWith($q)){ $i=$v.IndexOf($q,1); if($i -ge 1){$v=$v.Substring(1,$i-1).Replace('\\','\')}else{$v=($v.Substring(1) -replace '\s+#.*$','')} } elseif($v.StartsWith($s)){ $t=$v.Substring(1).Replace($s+$s,$c1); $i=$t.IndexOf($s); if($i -ge 0){$v=$t.Substring(0,$i).Replace($c1,$s)}else{$v=($t -replace '\s+#.*$','')} } else { $v=($v -replace '\s+#.*$','') }; $out=$v.Trim() } }; return $out }; function w($p){ if(-not $p){return ''}; $p=$p.Replace('/','\').Trim(); if($p.StartsWith('\\')){ $b=($p.TrimStart('\') -replace '\\+','\').TrimEnd('\'); if(-not $b){return ''}; return '\\'+$b } else { return ($p -replace '\\+','\').TrimEnd('\') } }; $g=(y 'gcp_bucket_path') -replace '^gs:[/\\]+',''; $g=$g.Replace('\','/').Trim('/'); $src=w (y 'output_directory'); $ext=(y 'video_extension').Trim().TrimStart('*').TrimStart('.'); if(-not $ext){$ext='MP4'}; $ext='.'+$ext; $lr=w (y 'log_file'); if($lr){ if($lr -match '^[A-Za-z]:$'){$ld=$lr}else{ $ld=[IO.Path]::GetDirectoryName($lr); if(-not $ld){$ld=$src}else{$ld=$ld.TrimEnd('\')} } }else{$ld=$src}; if($g){Write-Output ('GCP='+$g)}; if($src){Write-Output ('SRC='+$src)}; if($ext){Write-Output ('EXT='+$ext)}; if($ld){Write-Output ('LDIR='+$ld)}"`) do (
    if "%%A"=="GCP" set "GCP_BUCKET_PATH=%%B"
    if "%%A"=="SRC" set "LOCAL_SOURCE=%%B"
    if "%%A"=="EXT" set "VIDEO_EXT=%%B"
    if "%%A"=="LDIR" set "LOG_DIR=%%B"
)

:: Verify required parameters were found inside the chosen YAML
if not defined GCP_BUCKET_PATH (
    echo [!] FATAL ERROR: Missing or empty 'gcp_bucket_path:' key in "%CONFIG_FILE%"
    pause
    exit /b 1
)

if not defined LOCAL_SOURCE (
    echo [!] FATAL ERROR: Missing or empty 'output_directory:' key in "%CONFIG_FILE%"
    pause
    exit /b 1
)

:: LOG_DIR has trailing backslashes stripped (e.g., "S:" or "S:\logs"), so "%LOG_DIR%\..." has 1 slash
set "LOG_FILE=%LOG_DIR%\cloud_upload_rclone.log"

echo [+] Target Bucket Path:     %GCP_BUCKET_PATH%
echo [+] Local Output Directory: %LOCAL_SOURCE%\
echo [+] Target File Extension:  %VIDEO_EXT% (Case-insensitive)
echo [+] Log Output Directory:   %LOG_DIR%\
echo [+] Archive Log File:       %LOG_FILE%
echo [+] Bandwidth Limits:       Peak=%WORKDAY_BW% (Mon-Fri 07:00-17:00), Off-Peak=%OFF_HRS_BW%
echo [+] Parallel Streams:       %TRANSFERS% transfers, %CHECKERS% checkers (%GCS_CHUNK_SIZE% chunks)
echo.

:: ============================================================================
:: LOCAL DIRECTORY & MATCHING VIDEO FILE VALIDATION
:: ============================================================================
:: "%LOCAL_SOURCE%\." resolves cleanly to "S:\." for drive roots AND "S:\folder\."
:: for subfolders without escaping closing quotes. Halts if mapped drive is offline.
if not exist "%LOCAL_SOURCE%\." (
    echo [!] FATAL ERROR: Local output folder "%LOCAL_SOURCE%\" was not found.
    echo     Please verify 'output_directory' in your YAML and ensure any mapped network drives are connected.
    pause
    exit /b 1
)

:: Count matching video files in top-level directory (excludes subfolders via /a:-d; case-insensitive)
set "MATCHING_FILE_COUNT=0"
for /f %%C in ('dir /b /a:-d "%LOCAL_SOURCE%\*%VIDEO_EXT%" 2^>nul ^| C:\Windows\System32\find.exe /c /v ""') do (
    set "MATCHING_FILE_COUNT=%%C"
)

if "%MATCHING_FILE_COUNT%"=="0" (
    echo ==========================================================================
    echo  [!] WARNING: NO MATCHING VIDEO FILES FOUND
    echo ==========================================================================
    echo  No "*%VIDEO_EXT%" files were found inside the local output directory:
    echo    "%LOCAL_SOURCE%\"
    echo.
    echo  Possible causes:
    echo    1. Video processing has not been run yet for this configuration file.
    echo    2. An incorrect YAML configuration file or folder was selected.
    echo    3. Video files use a different extension than "%VIDEO_EXT%".
    echo.
    echo  Upload aborted—nothing to transfer.
    echo ==========================================================================
    echo.
    pause
    exit /b 1
)

echo [+] Local Video Files:      %MATCHING_FILE_COUNT% matching "*%VIDEO_EXT%" file(s) detected in folder.
echo.

if not exist "%LOG_DIR%\." (
    echo [-^>] Log folder "%LOG_DIR%\" not found.
    echo [-^>] Creating log directory structure automatically...
    mkdir "%LOG_DIR%"
    if errorlevel 1 (
        echo [!] FATAL ERROR: Could not create log directory "%LOG_DIR%\".
        pause
        exit /b 1
    )
    echo [+] Log directory created successfully.
    echo.
)

:: Standardized Non-Admin System Directory Definitions
set "SHARED_RCLONE_DIR=%LOCALAPPDATA%\Programs\rclone"
set "RCLONE_EXE=%SHARED_RCLONE_DIR%\rclone.exe"
set "RCLONE_CONFIG_DIR=%APPDATA%\rclone"
set "RCLONE_CONFIG_FILE=%RCLONE_CONFIG_DIR%\rclone.conf"

:: Hardcoded Win32 Utilities (Bypasses PowerShell GPO Interception)
set "WIN_CURL=C:\Windows\System32\curl.exe"
set "WIN_TAR=C:\Windows\System32\tar.exe"

:: ============================================================================
:: RCLONE INSTALL, IF NEEDED
:: ============================================================================
echo [-^>] Scanning system for existing rclone installations...
set "RCLONE_BIN="

if exist "%RCLONE_EXE%" (
    echo [+] Standardized user-level rclone installation detected.
    set "RCLONE_BIN=%RCLONE_EXE%"
    goto :verify_configuration
)

for /f "usebackq delims=" %%R in (`where rclone 2^>nul`) do (
    if not defined RCLONE_BIN set "RCLONE_BIN=%%R"
)

if defined RCLONE_BIN (
    echo [+] Existing global rclone installation detected: "%RCLONE_BIN%"
    goto :verify_configuration
)

echo [!] rclone engine not detected. Initiating native system installation...
if not exist "%SHARED_RCLONE_DIR%\." mkdir "%SHARED_RCLONE_DIR%"

set "TEMP_ZIP=%TEMP%\rclone_download_%RANDOM%.zip"
set "TEMP_EXTRACT=%TEMP%\rclone_extract_%RANDOM%"

echo [-^>] Fetching clean production binary via native Win32 curl...
"%WIN_CURL%" -f -L "https://downloads.rclone.org/rclone-current-windows-amd64.zip" -o "%TEMP_ZIP%"
if not "%ERRORLEVEL%"=="0" (
    echo [!] FATAL ERROR: Network download via system curl failed.
    if exist "%TEMP_ZIP%" del "%TEMP_ZIP%" >nul 2>&1
    pause
    exit /b 1
)

echo [-^>] Unpacking application assets via native Win32 tar...
if exist "%TEMP_EXTRACT%\." rmdir /s /q "%TEMP_EXTRACT%"
mkdir "%TEMP_EXTRACT%"

"%WIN_TAR%" -xf "%TEMP_ZIP%" -C "%TEMP_EXTRACT%"
if not "%ERRORLEVEL%"=="0" (
    echo [!] FATAL ERROR: Extraction via system tar failed.
    if exist "%TEMP_ZIP%" del "%TEMP_ZIP%" >nul 2>&1
    if exist "%TEMP_EXTRACT%\." rmdir /s /q "%TEMP_EXTRACT%" >nul 2>&1
    pause
    exit /b 1
)

echo [-^>] Deploying engine to centralized user directory...
for /r "%TEMP_EXTRACT%" %%F in (rclone.exe) do (
    if exist "%%F" move /y "%%F" "%SHARED_RCLONE_DIR%\" >nul
)

if exist "%TEMP_ZIP%" del "%TEMP_ZIP%" >nul 2>&1
if exist "%TEMP_EXTRACT%\." rmdir /s /q "%TEMP_EXTRACT%" >nul 2>&1

if not exist "%RCLONE_EXE%" (
    echo [!] FATAL ERROR: Deployment failed. rclone.exe not found in "%SHARED_RCLONE_DIR%".
    pause
    exit /b 1
)

set "RCLONE_BIN=%RCLONE_EXE%"
echo [+] Centralized rclone engine successfully deployed.

:: ============================================================================
:: RCLONE CONFIGURATION & OAUTH AUTHENTICATION
:: ============================================================================
:verify_configuration
if not exist "%RCLONE_CONFIG_DIR%\." mkdir "%RCLONE_CONFIG_DIR%"

:: Initialize or update rclone.conf with explicit GCS parameters
if not exist "%RCLONE_CONFIG_FILE%" (
    echo [-^>] Initializing base rclone config file...
    > "%RCLONE_CONFIG_FILE%" echo [gcp_remote]
    >> "%RCLONE_CONFIG_FILE%" echo type = google cloud storage
    >> "%RCLONE_CONFIG_FILE%" echo provider = Google
    >> "%RCLONE_CONFIG_FILE%" echo bucket_policy_only = true
) else (
    C:\Windows\System32\findstr.exe /i /c:"[gcp_remote]" "%RCLONE_CONFIG_FILE%" >nul 2>&1
    if errorlevel 1 (
        >> "%RCLONE_CONFIG_FILE%" echo.
        >> "%RCLONE_CONFIG_FILE%" echo [gcp_remote]
        >> "%RCLONE_CONFIG_FILE%" echo type = google cloud storage
        >> "%RCLONE_CONFIG_FILE%" echo provider = Google
        >> "%RCLONE_CONFIG_FILE%" echo bucket_policy_only = true
    )
)

:: Strip legacy 'object_acl' line safely using UTF-8 (no BOM) and $env:RCLONE_CONFIG_FILE
if exist "%RCLONE_CONFIG_FILE%" powershell -NoProfile -ExecutionPolicy Bypass -Command "$c = @(Get-Content -LiteralPath $env:RCLONE_CONFIG_FILE) -notmatch '^\s*object_acl\s*='; [IO.File]::WriteAllLines($env:RCLONE_CONFIG_FILE, [string[]]$c, (New-Object Text.UTF8Encoding $false))" >nul 2>&1

:: WRITE TEST: Create a temporary local file and attempt to write it to GCS
echo [-^>] Performing preliminary WRITE access test on GCS bucket...
set "TEST_ID=%RANDOM%_%RANDOM%"
set "WRITE_TEST_LOCAL=%TEMP%\.rclone_write_test_%TEST_ID%.tmp"
set "WRITE_TEST_REMOTE=gcp_remote:%GCP_BUCKET_PATH%/.rclone_write_test_%TEST_ID%.tmp"
> "%WRITE_TEST_LOCAL%" echo gcp_write_test

"%RCLONE_BIN%" copyto "%WRITE_TEST_LOCAL%" "%WRITE_TEST_REMOTE%" --gcs-bucket-policy-only >nul 2>&1
if "%ERRORLEVEL%"=="0" (
    echo [+] Storage WRITE access verified. Workstation authorized.
    "%RCLONE_BIN%" deletefile "%WRITE_TEST_REMOTE%" --gcs-bucket-policy-only >nul 2>&1
    if exist "%WRITE_TEST_LOCAL%" del "%WRITE_TEST_LOCAL%" >nul 2>&1
    goto :execute_bulk_upload
)

if exist "%WRITE_TEST_LOCAL%" del "%WRITE_TEST_LOCAL%" >nul 2>&1

echo.
echo ==========================================================================
echo  ACTION REQUIRED: Google Cloud Storage authorization needed
echo ==========================================================================
echo [!] Unable to WRITE files to "gcp_remote:%GCP_BUCKET_PATH%".
echo [-^>] Re-authenticating browser OAuth connection with Google Cloud...
echo.

:: Launch interactive reconnect to request full write permissions
"%RCLONE_BIN%" config reconnect gcp_remote:

:: Re-verify WRITE access
echo [-^>] Re-testing bucket WRITE access...
> "%WRITE_TEST_LOCAL%" echo gcp_write_test
"%RCLONE_BIN%" copyto "%WRITE_TEST_LOCAL%" "%WRITE_TEST_REMOTE%" --gcs-bucket-policy-only
if not "%ERRORLEVEL%"=="0" (
    echo.
    echo [!] FATAL ERROR: Bucket write test failed again.
    echo     Please ensure your Google account has 'Storage Object Admin' or 
    echo     'Storage Object Creator' permissions assigned in Google Cloud Console.
    if exist "%WRITE_TEST_LOCAL%" del "%WRITE_TEST_LOCAL%" >nul 2>&1
    pause
    exit /b 1
)

echo [+] Bucket WRITE access successfully validated!
"%RCLONE_BIN%" deletefile "%WRITE_TEST_REMOTE%" --gcs-bucket-policy-only >nul 2>&1
if exist "%WRITE_TEST_LOCAL%" del "%WRITE_TEST_LOCAL%" >nul 2>&1

:: ============================================================================
:: FILE UPLOAD (FILTERED BY VIDEO EXTENSION)
:: ============================================================================
:execute_bulk_upload
echo.
echo ==========================================================================
echo                        Bulk Cloud Uploader (rclone)
echo ==========================================================================
echo.
echo [+] Local Source:  %LOCAL_SOURCE%\ (%MATCHING_FILE_COUNT% matching files)
echo [+] Remote Target: gcp_remote:%GCP_BUCKET_PATH%
echo [+] File Filter:   *%VIDEO_EXT% (Case-insensitive, parent directory only)
echo [+] Transfers:     %TRANSFERS% parallel streams (%GCS_CHUNK_SIZE% chunks)
echo [+] Verification:  --checksum (Verifies size + MD5 hash; catches reprocessed files)
echo [+] Logging To:    %LOG_FILE%
echo [+] Initializing upload transaction...
echo --------------------------------------------------------------------------
echo.

:: Write session header marker to log file (standalone lines protect '(' and ')' in paths)
>> "%LOG_FILE%" echo =======================================================================
>> "%LOG_FILE%" echo ARCHIVE SESSION STARTED: %DATE% %TIME%
>> "%LOG_FILE%" echo Local Source:  %LOCAL_SOURCE%\ (%MATCHING_FILE_COUNT% local files detected)
>> "%LOG_FILE%" echo Target Bucket: %GCP_BUCKET_PATH%
>> "%LOG_FILE%" echo Bandwidth Cap: Peak=%WORKDAY_BW% (Mon-Fri 07:00-17:00), Off-Peak=%OFF_HRS_BW%
>> "%LOG_FILE%" echo =======================================================================

:: Weekly bandwidth schedule:
::   Mon-Fri 00:00-07:00 -> OFF_HRS_BW (off)
::   Mon-Fri 07:00-17:00 -> WORKDAY_BW (5M)
::   Mon-Fri 17:00-24:00 -> OFF_HRS_BW (off)
::   Sat & Sun All Day   -> OFF_HRS_BW (off)
set "BW_SCHEDULE=Mon-00:00,%OFF_HRS_BW% Mon-07:00,%WORKDAY_BW% Mon-17:00,%OFF_HRS_BW% Tue-00:00,%OFF_HRS_BW% Tue-07:00,%WORKDAY_BW% Tue-17:00,%OFF_HRS_BW% Wed-00:00,%OFF_HRS_BW% Wed-07:00,%WORKDAY_BW% Wed-17:00,%OFF_HRS_BW% Thu-00:00,%OFF_HRS_BW% Thu-07:00,%WORKDAY_BW% Thu-17:00,%OFF_HRS_BW% Fri-00:00,%OFF_HRS_BW% Fri-07:00,%WORKDAY_BW% Fri-17:00,%OFF_HRS_BW% Sat-00:00,%OFF_HRS_BW% Sun-00:00,%OFF_HRS_BW%"

:: Execute verified bulk upload (--ignore-existing omitted so --checksum validates existing cloud files)
"%RCLONE_BIN%" copy "%LOCAL_SOURCE%\." "gcp_remote:%GCP_BUCKET_PATH%" ^
    --include "*%VIDEO_EXT%" ^
    --ignore-case ^
    --max-depth 1 ^
    --gcs-bucket-policy-only ^
    --transfers %TRANSFERS% ^
    --checkers %CHECKERS% ^
    --gcs-chunk-size %GCS_CHUNK_SIZE% ^
    --retries 3 ^
    --low-level-retries 10 ^
    --log-file "%LOG_FILE%" ^
    --log-level INFO ^
    -P ^
    -M ^
    --fast-list ^
    --checksum ^
    --bwlimit "%BW_SCHEDULE%"

set "TRANSFER_STATUS=%ERRORLEVEL%"

if not "%TRANSFER_STATUS%"=="0" goto :upload_failed

>> "%LOG_FILE%" echo.
>> "%LOG_FILE%" echo ARCHIVE SESSION COMPLETED SUCCESSFULLY: %DATE% %TIME%
>> "%LOG_FILE%" echo -----------------------------------------------------------------------

echo.
echo --------------------------------------------------------------------------
echo [+] Upload complete. All %MATCHING_FILE_COUNT% local file(s) verified by MD5 checksum.
echo [+] Execution log saved to: "%LOG_FILE%"
echo ==========================================================================
echo.
pause
exit /b 0

:upload_failed
>> "%LOG_FILE%" echo.
>> "%LOG_FILE%" echo ARCHIVE SESSION FAILED (Exit Code: %TRANSFER_STATUS%): %DATE% %TIME%
>> "%LOG_FILE%" echo -----------------------------------------------------------------------

echo.
echo --------------------------------------------------------------------------
echo [!] FATAL ERROR: Upload transaction failed with error code %TRANSFER_STATUS%.
echo [!] Please inspect the log file for details: "%LOG_FILE%"
echo ==========================================================================
echo.
pause
exit /b %TRANSFER_STATUS%