# 不用 Gradle 的 APK 打包脚本（Windows / PowerShell）。
#
# 需要：JDK 21、Android SDK（build-tools 35.0.0 + platform android-35）、Python 3（PATH 里有 python）。
# aapt2 读不了带中文的路径，所以先复制到 ASCII 工作目录里再打包。
#
# 用法：
#   .\build.ps1
#   或在环境变量里指定 JAVA_HOME / ANDROID_HOME。

param(
    [string]$Jdk = $env:JAVA_HOME,
    [string]$Sdk = $env:ANDROID_HOME,
    [string]$WorkDir = (Join-Path $env:TEMP "dsh-mobile-build")
)

$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$srcApp = Join-Path $here "app"
$dist = Join-Path $here "dist"

if (-not $Jdk) { throw "缺少 JAVA_HOME（JDK 21）" }
if (-not $Sdk) { throw "缺少 ANDROID_HOME（Android SDK）" }
$jdk = $Jdk
$bt = Join-Path $Sdk "build-tools\35.0.0"
$platform = Join-Path $Sdk "platforms\android-35\android.jar"

$env:JAVA_HOME = $jdk
$env:ANDROID_HOME = $Sdk
$env:PATH = (Join-Path $jdk "bin") + ";" + $env:PATH

if (Test-Path $WorkDir) { Remove-Item $WorkDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $WorkDir, (Join-Path $WorkDir "gen"), (Join-Path $WorkDir "classes"), (Join-Path $WorkDir "dex"), $dist | Out-Null
Copy-Item (Join-Path $srcApp "*") $WorkDir -Recurse -Force

$root = Join-Path $WorkDir "app"
if (-not (Test-Path $root)) { $root = $WorkDir }

Write-Host "[1/7] compile resources"
& (Join-Path $bt "aapt2.exe") compile --dir (Join-Path $root "res") -o (Join-Path $WorkDir "res.zip")
if ($LASTEXITCODE -ne 0) { throw "aapt2 compile failed" }

Write-Host "[2/7] link resources"
& (Join-Path $bt "aapt2.exe") link -o (Join-Path $WorkDir "base.apk") -I $platform --manifest (Join-Path $root "AndroidManifest.xml") (Join-Path $WorkDir "res.zip") --java (Join-Path $WorkDir "gen")
if ($LASTEXITCODE -ne 0) { throw "aapt2 link failed" }

Write-Host "[3/7] compile java"
$javaFiles = @()
$javaFiles += (Join-Path $root "src\com\sidu\app\MainActivity.java")
$javaFiles += (Get-ChildItem (Join-Path $WorkDir "gen") -Recurse -Filter "*.java" | ForEach-Object { $_.FullName })
& javac -encoding UTF-8 -source 11 -target 11 -classpath $platform -d (Join-Path $WorkDir "classes") $javaFiles
if ($LASTEXITCODE -ne 0) { throw "javac failed" }

Write-Host "[4/7] build classes.jar + dex"
& jar cf (Join-Path $WorkDir "classes.jar") -C (Join-Path $WorkDir "classes") .
if ($LASTEXITCODE -ne 0) { throw "jar failed" }
& (Join-Path $bt "d8.bat") --release --lib $platform --output (Join-Path $WorkDir "dex") (Join-Path $WorkDir "classes.jar")
if ($LASTEXITCODE -ne 0) { throw "d8 failed" }

Write-Host "[5/7] add classes.dex into apk"
$merge = @'
import shutil, sys, zipfile
base, dex, out = sys.argv[1], sys.argv[2], sys.argv[3]
shutil.copyfile(base, out)
with zipfile.ZipFile(out, "a", zipfile.ZIP_DEFLATED) as z:
    z.write(dex, "classes.dex")
print("merged", out)
'@
$mergePath = Join-Path $WorkDir "merge_dex.py"
[System.IO.File]::WriteAllText($mergePath, $merge, [System.Text.UTF8Encoding]::new($false))
& python $mergePath (Join-Path $WorkDir "base.apk") (Join-Path $WorkDir "dex\classes.dex") (Join-Path $WorkDir "unsigned.apk")
if ($LASTEXITCODE -ne 0) { throw "merge dex failed" }

Write-Host "[6/7] zipalign"
& (Join-Path $bt "zipalign.exe") -f 4 (Join-Path $WorkDir "unsigned.apk") (Join-Path $WorkDir "aligned.apk")
if ($LASTEXITCODE -ne 0) { throw "zipalign failed" }

Write-Host "[7/7] sign"
$ks = Join-Path $WorkDir "sidu.keystore"
$pass = "sidu123456"
if (-not (Test-Path $ks)) {
    & keytool -genkeypair -keystore $ks -alias sidu -keyalg RSA -keysize 2048 -validity 10000 -storepass $pass -keypass $pass -dname "CN=Sidu, O=Sidu, C=CN"
    if ($LASTEXITCODE -ne 0) { throw "keytool failed" }
}

$apk = Join-Path $dist "sidu.apk"
& (Join-Path $bt "apksigner.bat") sign --ks $ks --ks-pass "pass:$pass" --ks-key-alias sidu --out $apk (Join-Path $WorkDir "aligned.apk")
if ($LASTEXITCODE -ne 0) { throw "apksigner failed" }

& (Join-Path $bt "apksigner.bat") verify --print-certs $apk
& (Join-Path $bt "aapt2.exe") dump badging $apk | Select-Object -First 3
Write-Host "APK: $apk"
