@echo off
setlocal
pushd "%~dp0" || exit /b 1
set "batch="
set "quick="
set "illustrated="
set "failed=0"
for %%a in (%*) do (
  if /i "%%~a"=="--batch" set "batch=1"
  if /i "%%~a"=="--quick" set "quick=1"
  if /i "%%~a"=="--illustrated" set "illustrated=1"
)
set "QT_PLUGIN_PATH=%CD%"
set "QT_QPA_PLATFORM=offscreen"
set "COSET_TEST_PORT="
set "COSET_FIXTURE="
set "COSET_BENCHMARK="
set "COSET_TEST_GIT="
if exist "Git\cmd\git.exe" set "COSET_TEST_GIT=%CD%\Git\cmd\git.exe"
if defined illustrated goto illustrated
if not exist "coset-native-check.exe" goto preview
echo Running Windows desktop checks with temporary papers and a local test service.
call :check coset-native-check.exe platform
call :check coset-windows-check.exe -platform offscreen
call :check coset-update-check.exe -platform offscreen
if defined quick (
  call :check coset-check.exe -platform offscreen sharedParity sharedWorkspaceUI projectCatalog unicodePasteAndRealSave
  goto done
)
call :check coset-native-check.exe tex
call :check coset-library-check.exe -platform offscreen
call :check coset-check.exe -platform offscreen
if exist coset-core-check.exe (
  for %%s in (core desktop files folder local process reconnect service) do call :check coset-%%s-check.exe --test-threads=2
)
goto done

:illustrated
if not exist "Illustrated\main.tex" (
  echo Missing the illustrated paper. Use a complete Windows checks build.
  set "failed=1"
  goto done
)
echo Checking 20 edits across five passages, with a one-minute pause near the end.
set "COSET_FIXTURE=%CD%\Illustrated"
set "COSET_BENCHMARK=1"
set "COSET_BENCHMARK_ILLUSTRATED=1"
set "COSET_BENCHMARK_TOUR=1"
set "COSET_BENCHMARK_IDLE=1"
set "COSET_BENCHMARK_DETAIL=1"
set "COSET_BENCHMARK_SECTIONS=29"
set "COSET_BENCHMARK_SINGLE=0"
set "QTEST_FUNCTION_TIMEOUT=420000"
if "%COSET_TEST_EMULATED%"=="1" set "QTEST_FUNCTION_TIMEOUT=2100000"
call :check coset-check.exe performance -platform offscreen
goto done

:preview
echo Checking the standalone offline preview.
set "QT_QPA_PLATFORM=offscreen"
call :check coset-files-check.exe --test-threads=1
call :check coset-local-check.exe --test-threads=1
call :check coset-windows-check.exe -platform offscreen
goto done

:check
echo.
echo Running %*
if not exist "%~1" (
  echo Missing %~1. Run this command from the separate checks build.
  set "failed=1"
  exit /b 0
)
.\%*
if not "%errorlevel%"=="0" set "failed=1"
exit /b 0

:done
echo.
if "%failed%"=="0" (echo All requested checks passed.) else (echo One or more checks failed.)
popd
if not defined batch pause
exit /b %failed%
