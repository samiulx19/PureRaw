if (-not $env:JAVA_HOME -and (Test-Path "$env:ProgramFiles\Android\Android Studio\jbr")) {
    $env:JAVA_HOME = "$env:ProgramFiles\Android\Android Studio\jbr"
}
if (Test-Path "$PSScriptRoot\.tools\sdk") {
    $env:ANDROID_HOME = "$PSScriptRoot\.tools\sdk"
}
$env:GRADLE_USER_HOME = "$PSScriptRoot\.tools\gradle-home"
$env:Path = "$env:JAVA_HOME\bin;$env:ANDROID_HOME\platform-tools;$PSScriptRoot\.tools\llvm\bin;$env:Path"
